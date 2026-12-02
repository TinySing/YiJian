// CompanyModelQuotaProvider.swift — 公司内部模型当日消耗监测（支持直接粘贴 Chrome Copy as cURL）
//
// 工作方式：
// 1. 用户在浏览器 DevTools 右键统计接口（如 activity?start_date=...&end_date=...）→ Copy as cURL，
//    在「一见 → 设置 → AI 用量 → 公司模型」中一键粘贴导入。
// 2. CurlCommandParser 在本地解析 URL、Method、Headers（含 Cookie / Authorization）、Body；
//    解析结果 JSON 经 Base64 编码后通过 /usr/bin/security -i 存入 macOS 登录钥匙串，不落盘明文、不进日志。
// 3. 每次刷新自动将 URL 查询参数（或 JSON Body）里的 start_date / end_date 动态替换为「今天 yyyy-MM-dd」，
//    只需配置一次，跨天自动查询当日消耗。
// 4. 响应默认解析 { code: 0, data: { summary: { total_spend, total_api_requests, total_tokens } } }，
//    并按配置的每日上限（默认 ¥500）计算百分比进度条。

import Foundation

// MARK: - 解析后的 cURL 请求结构（仅存钥匙串）

struct ParsedCurlRequest: Codable, Equatable {
    let url: String
    let method: String
    let headers: [String: String]
    let body: String?

    /// 脱敏展示（仅 host + path，不含 query/token/cookie）
    var redactedEndpoint: String {
        guard let comps = URLComponents(string: url), let host = comps.host else {
            return "已配置自定义接口"
        }
        let path = comps.path.isEmpty ? "/" : comps.path
        if path.count > 36 {
            let tail = String(path.suffix(28))
            return "\(host)/…\(tail)"
        }
        return "\(host)\(path)"
    }
}

enum CurlParseError: LocalizedError {
    case empty
    case missingURL
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .empty:      return "请先粘贴 cURL 命令"
        case .missingURL: return "未在 cURL 中识别到 http/https 请求地址"
        case .invalidURL: return "识别到的 URL 格式无效"
        }
    }
}

// MARK: - cURL 命令解析器（兼容 Chrome / Edge / Safari / Firefox 的 Copy as cURL）

enum CurlCommandParser {

    private static let ignoredHeaders: Set<String> = [
        "host",
        "content-length",
        "accept-encoding",
        "connection",
        "keep-alive",
        "upgrade-insecure-requests",
        "sec-fetch-dest",
        "sec-fetch-mode",
        "sec-fetch-site",
        "priority",
        ":authority",
        ":method",
        ":path",
        ":scheme"
    ]

    static func parse(_ raw: String) -> Result<ParsedCurlRequest, CurlParseError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }

        // 兼容直接只贴了一个 URL 的情况（无 header 时也能测试）
        if (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")),
           !trimmed.contains(" "), !trimmed.contains("\n") {
            guard URL(string: trimmed) != nil else { return .failure(.invalidURL) }
            return .success(ParsedCurlRequest(url: trimmed, method: "GET", headers: [:], body: nil))
        }

        let tokens = tokenizeShell(trimmed)
        guard !tokens.isEmpty else { return .failure(.empty) }

        var urlString: String?
        var explicitMethod: String?
        var headers: [String: String] = [:]
        var cookies: [String] = []
        var bodyParts: [String] = []

        var i = 0
        if tokens[0].lowercased() == "curl" {
            i = 1
        }

        while i < tokens.count {
            let tok = tokens[i]
            switch tok {
            case "-X", "--request":
                if i + 1 < tokens.count {
                    explicitMethod = tokens[i + 1].uppercased()
                    i += 2
                    continue
                }
            case "--url":
                if i + 1 < tokens.count {
                    urlString = tokens[i + 1]
                    i += 2
                    continue
                }
            case "-H", "--header":
                if i + 1 < tokens.count {
                    addHeader(tokens[i + 1], to: &headers, cookies: &cookies)
                    i += 2
                    continue
                }
            case "-b", "--cookie":
                if i + 1 < tokens.count {
                    let c = tokens[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !c.isEmpty { cookies.append(c) }
                    i += 2
                    continue
                }
            case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode":
                if i + 1 < tokens.count {
                    bodyParts.append(tokens[i + 1])
                    i += 2
                    continue
                }
            case "-A", "--user-agent":
                if i + 1 < tokens.count {
                    headers["User-Agent"] = tokens[i + 1]
                    i += 2
                    continue
                }
            case "-e", "--referer":
                if i + 1 < tokens.count {
                    headers["Referer"] = tokens[i + 1]
                    i += 2
                    continue
                }
            case "-u", "--user":
                if i + 1 < tokens.count {
                    if let authData = tokens[i + 1].data(using: .utf8) {
                        headers["Authorization"] = "Basic \(authData.base64EncodedString())"
                    }
                    i += 2
                    continue
                }
            case "--compressed", "-s", "--silent", "-S", "--show-error", "-L", "--location",
                 "-k", "--insecure", "-i", "--include", "-v", "--verbose", "--http2", "--http1.1", "-g", "--globoff":
                i += 1
                continue
            default:
                if tok.hasPrefix("-H") && tok.count > 2 {
                    addHeader(String(tok.dropFirst(2)), to: &headers, cookies: &cookies)
                    i += 1
                    continue
                }
                if tok.hasPrefix("--header=") {
                    addHeader(String(tok.dropFirst("--header=".count)), to: &headers, cookies: &cookies)
                    i += 1
                    continue
                }
                if tok.hasPrefix("--url=") {
                    urlString = String(tok.dropFirst("--url=".count))
                    i += 1
                    continue
                }
                if (tok.hasPrefix("http://") || tok.hasPrefix("https://")), urlString == nil {
                    urlString = tok
                    i += 1
                    continue
                }
            }
            i += 1
        }

        guard let finalURL = urlString, !finalURL.isEmpty else {
            return .failure(.missingURL)
        }
        guard URL(string: finalURL)?.host != nil else {
            return .failure(.invalidURL)
        }

        if !cookies.isEmpty {
            let existingCookieKey = headers.keys.first { $0.lowercased() == "cookie" }
            let joined = cookies.joined(separator: "; ")
            if let key = existingCookieKey, let old = headers[key], !old.isEmpty {
                headers[key] = "\(old); \(joined)"
            } else {
                headers["Cookie"] = joined
            }
        }

        let body = bodyParts.isEmpty ? nil : bodyParts.joined(separator: "&")
        let method = explicitMethod ?? (body != nil ? "POST" : "GET")

        return .success(ParsedCurlRequest(
            url: finalURL,
            method: method,
            headers: headers,
            body: body
        ))
    }

    private static func addHeader(_ rawHeader: String, to headers: inout [String: String], cookies: inout [String]) {
        guard let colon = rawHeader.firstIndex(of: ":") else { return }
        let name = rawHeader[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = rawHeader[rawHeader.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = name.lowercased()
        guard !name.isEmpty, !ignoredHeaders.contains(lower) else { return }
        if lower == "cookie" {
            if !value.isEmpty { cookies.append(value) }
            return
        }
        headers[name] = value
    }

    /// Shell 词法拆分：支持 `\` 续行、`'...'`、`$'...'`、`"..."` 和转义符
    private static func tokenizeShell(_ input: String) -> [String] {
        // 先去掉续行符 `\<newline>`
        let normalized = input
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")

        var tokens: [String] = []
        var current = ""
        var inToken = false
        var inSingle = false
        var inDouble = false
        var inAnsiSingle = false

        let chars = Array(normalized)
        var i = 0
        while i < chars.count {
            let ch = chars[i]

            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    current.append(ch)
                }
                i += 1
                continue
            }

            if inAnsiSingle {
                if ch == "\\" && i + 1 < chars.count {
                    let next = chars[i + 1]
                    switch next {
                    case "n": current.append("\n")
                    case "r": current.append("\r")
                    case "t": current.append("\t")
                    case "'": current.append("'")
                    case "\"": current.append("\"")
                    case "\\": current.append("\\")
                    default: current.append(next)
                    }
                    i += 2
                    continue
                } else if ch == "'" {
                    inAnsiSingle = false
                    i += 1
                    continue
                } else {
                    current.append(ch)
                    i += 1
                    continue
                }
            }

            if inDouble {
                if ch == "\\" && i + 1 < chars.count {
                    let next = chars[i + 1]
                    if next == "\"" || next == "\\" || next == "$" || next == "`" {
                        current.append(next)
                        i += 2
                        continue
                    }
                }
                if ch == "\"" {
                    inDouble = false
                } else {
                    current.append(ch)
                }
                i += 1
                continue
            }

            // 未在引号中
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                if inToken {
                    tokens.append(current)
                    current = ""
                    inToken = false
                }
                i += 1
                continue
            }

            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "'" {
                inAnsiSingle = true
                inToken = true
                i += 2
                continue
            }

            if ch == "'" {
                inSingle = true
                inToken = true
                i += 1
                continue
            }

            if ch == "\"" {
                inDouble = true
                inToken = true
                i += 1
                continue
            }

            if ch == "\\" && i + 1 < chars.count {
                current.append(chars[i + 1])
                inToken = true
                i += 2
                continue
            }

            current.append(ch)
            inToken = true
            i += 1
        }

        if inToken {
            tokens.append(current)
        }
        return tokens
    }
}

// MARK: - 钥匙串与配置存储（仅 Base64 存钥匙串，明文绝不落盘）

enum CompanyModelKeychainStore {
    static let service = "com.user.mactool.company-model"
    static let account = "curl-config"

    static let dailyLimitDefaultsKey = "company_model_daily_limit"
    static let redactedEndpointDefaultsKey = "company_model_redacted_endpoint"
    static let defaultDailyLimit: Double = 500.0

    static var dailyLimit: Double {
        get {
            let v = UserDefaults.standard.double(forKey: dailyLimitDefaultsKey)
            return v > 0 ? v : defaultDailyLimit
        }
        set {
            let safe = max(1, newValue)
            UserDefaults.standard.set(safe, forKey: dailyLimitDefaultsKey)
        }
    }

    static var redactedEndpoint: String? {
        get { UserDefaults.standard.string(forKey: redactedEndpointDefaultsKey) }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: redactedEndpointDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: redactedEndpointDefaultsKey)
            }
        }
    }

    /// 序列化后以 Base64 通过 stdin 写入登录钥匙串（彻底避免引号/Cookie 特殊字符问题）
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

        do {
            try process.run()
        } catch {
            return false
        }

        let cmd = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -w \"\(b64)\"\n"
        if let data = cmd.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(data)
        }
        try? inPipe.fileHandleForWriting.close()
        process.waitUntilExit()

        let ok = process.terminationStatus == 0
        if ok {
            redactedEndpoint = request.redactedEndpoint
        }
        return ok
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
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded = Data(base64Encoded: cleaned),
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
        redactedEndpoint = nil
    }

    static func hasConfig() -> Bool {
        load() != nil
    }
}

// MARK: - Provider 实现

@MainActor
final class CompanyModelQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .companyModel
    let displayName = "DeepBank"

    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    private var cachedRequest: ParsedCurlRequest?
    private var session: URLSession?
    private var sessionHost: String?

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
    }

    deinit {
        session?.invalidateAndCancel()
    }

    private func session(for allowedHost: String) -> URLSession {
        if let existing = session, sessionHost == allowedHost {
            return existing
        }
        session?.invalidateAndCancel()
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 12
        sessionConfig.timeoutIntervalForResource = 18
        let created = URLSession(
            configuration: sessionConfig,
            delegate: SameHostRedirectDelegate(allowedHost: allowedHost),
            delegateQueue: nil
        )
        session = created
        sessionHost = allowedHost
        return created
    }

    func invalidateCache() {
        cachedResult = nil
        cachedAt = nil
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        let today = Self.todayDateString()
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL,
           (cached.dailySpend == nil || cached.dailySpend?.dateString == today) {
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
                    balance: prev.balance,
                    dailySpend: prev.dailySpend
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

    // MARK: - 发起当日统计请求

    private func fetchOnce() async -> QuotaWindowResult {
        let config: ParsedCurlRequest?
        if let existing = cachedRequest {
            config = existing
        } else {
            let loaded = await Task.detached(priority: .utility) {
                CompanyModelKeychainStore.load()
            }.value
            cachedRequest = loaded
            config = loaded
        }

        guard let parsed = config else {
            return unknown("未配置 cURL（请在设置中粘贴）")
        }

        let todayStr = Self.todayDateString()
        guard let targetURL = Self.resolveURLForToday(parsed.url, today: todayStr),
              let allowedHost = targetURL.host else {
            return unknown("配置的接口 URL 无效")
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = parsed.method
        req.timeoutInterval = 12

        var hasAccept = false
        for (k, v) in parsed.headers {
            if k.lowercased() == "accept" { hasAccept = true }
            req.setValue(v, forHTTPHeaderField: k)
        }
        if !hasAccept {
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        }

        if let body = parsed.body {
            let resolvedBody = Self.resolveBodyDatesForToday(body, today: todayStr)
            req.httpBody = resolvedBody.data(using: .utf8)
        }

        let activeSession = session(for: allowedHost)

        do {
            let (data, response) = try await activeSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return unknown("响应异常")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return unknown("登录凭证已失效（\(http.statusCode)），请重新粘贴 cURL")
            }
            if http.statusCode == 429 {
                return unknown("请求过于频繁（429）")
            }
            guard (200...299).contains(http.statusCode) else {
                return unknown("接口返回 \(http.statusCode)")
            }
            return parse(data: data, today: todayStr)
        } catch let err as URLError where err.code == .timedOut {
            return unknown("请求超时（请检查公司内网 / VPN）")
        } catch {
            return unknown("网络请求失败（请检查公司内网 / VPN）")
        }
    }

    // MARK: - 自动将日期参数替换为「今天 yyyy-MM-dd」

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    nonisolated private static func todayDateString() -> String {
        dateFormatter.string(from: Date())
    }

    nonisolated private static func isYYYYMMDD(_ value: String) -> Bool {
        guard value.count == 10 else { return false }
        let chars = Array(value)
        return chars[4] == "-" && chars[7] == "-" &&
            chars.enumerated().allSatisfy { idx, ch in
                idx == 4 || idx == 7 || (ch >= "0" && ch <= "9")
            }
    }

    nonisolated static func resolveURLForToday(_ rawURL: String, today: String) -> URL? {
        guard var comps = URLComponents(string: rawURL) else { return URL(string: rawURL) }
        let dateParamKeys: Set<String> = [
            "start_date", "end_date", "startdate", "enddate", "date", "day", "query_date"
        ]
        if var items = comps.queryItems, !items.isEmpty {
            for idx in items.indices {
                let keyLower = items[idx].name.lowercased()
                if dateParamKeys.contains(keyLower),
                   let val = items[idx].value,
                   isYYYYMMDD(val) {
                    items[idx].value = today
                }
            }
            comps.queryItems = items
        }
        return comps.url ?? URL(string: rawURL)
    }

    nonisolated private static func resolveBodyDatesForToday(_ body: String, today: String) -> String {
        // 替换 JSON body 中的 "start_date":"2026-12-01" / "end_date":"2026-12-01"
        let pattern = #""(start_date|end_date|startDate|endDate|date)"\s*:\s*"\d{4}-\d{2}-\d{2}""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return body }
        let range = NSRange(body.startIndex..., in: body)
        return regex.stringByReplacingMatches(in: body, range: range, withTemplate: "\"$1\":\"\(today)\"")
    }

    // MARK: - 响应解析（适配 DeepBank { code: 0, data: { summary: { total_spend } } }）

    private func parse(data: Data, today: String) -> QuotaWindowResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unknown("返回非 JSON（可能被重定向到登录页，请重新粘贴 cURL）")
        }

        // 业务状态码检查（如 code != 0）
        if let code = Self.intValue(root["code"]), code != 0 {
            let msg = (root["msg"] as? String) ?? (root["message"] as? String) ?? ""
            if code == 401 || code == 403 || msg.contains("登录") || msg.lowercased().contains("auth") || msg.lowercased().contains("token") {
                return unknown("登录已过期（\(msg.isEmpty ? "code \(code)" : msg)），请重新粘贴 cURL")
            }
            return unknown("接口报错（code \(code)\(msg.isEmpty ? "" : "：\(msg)")）")
        }

        let dataObj = root["data"] as? [String: Any]
        let summary = (dataObj?["summary"] as? [String: Any])
            ?? (root["summary"] as? [String: Any])
            ?? dataObj
            ?? root

        // 提取当日总花费（优先 total_spend，其次 spend / cost / total_cost）
        var spend: Double? = Self.doubleValue(summary["total_spend"])
            ?? Self.doubleValue(summary["spend"])
            ?? Self.doubleValue(summary["total_cost"])
            ?? Self.doubleValue(summary["cost"])

        // 若今日尚无消耗记录，summary 存在但 total_spend 可能为 null 或 details 为空数组 → 视为 ¥0.00
        if spend == nil,
           let details = dataObj?["details"] as? [[String: Any]] {
            if details.isEmpty {
                spend = 0
            } else {
                let summed = details.compactMap { Self.doubleValue($0["spend"]) }.reduce(0, +)
                spend = summed
            }
        }

        guard let totalSpend = spend else {
            return unknown("未找到 total_spend 字段，请确认复制的是使用统计接口的 cURL")
        }

        let requests = Self.intValue(summary["total_api_requests"])
            ?? Self.intValue(summary["total_requests"])
        let totalTokens = Self.intValue(summary["total_tokens"])
        let limit = CompanyModelKeychainStore.dailyLimit

        let info = DailySpendInfo(
            spent: max(0, totalSpend),
            dailyLimit: limit,
            currencySymbol: "¥",
            requests: requests,
            totalTokens: totalTokens,
            dateString: today
        )

        let status = Self.status(usedPercent: info.usedPercent)

        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [],
            planType: "今日",
            limitReached: info.usedPercent >= 100,
            status: status,
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil,
            extraQuotaText: nil,
            balance: nil,
            dailySpend: info
        )
    }

    /// 消耗比例状态分档：<70% 正常（绿），70–90% 注意（橙），≥90% 告急（玫红）
    nonisolated private static func status(usedPercent: Double) -> QuotaStatus {
        if usedPercent >= 90 { return .overdraft }
        if usedPercent >= 70 { return .low }
        return .active
    }

    nonisolated private static func doubleValue(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    nonisolated private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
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
