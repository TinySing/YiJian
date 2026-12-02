// MuseQuotaProvider.swift — Muse (muse.ai) 个人助手额度（移植自开源 CodexBar museai.js）
//
// 取数链路：
// 1. 每次刷新直接实时读取默认/本机 Chromium 浏览器（Chrome / Arc / Brave / Edge）的 muse.ai Cookie，
//    自动同步浏览器里最新轮换的登录态；钥匙串 AES 密钥仅缓存在内存中，避免反复弹密码框。
// 2. POST https://muse.ai/（Next.js Server Action: fetchSubscriptionAction）
//    Headers: Cookie, Accept: text/x-component, Next-Action, Origin, Sec-Fetch-*, Content-Type: text/plain;charset=UTF-8
//    Body: [{"includeAgreement":true}]
// 3. 若 Action ID 未缓存或因网页发版失效（HTTP 400/404/409），按 museai.js 规则有限扫描页面 chunk 发现新 ID 并重试一次。
// 4. 解析 React Flight（text/x-component）中 success == true 的 subscription 行：
//    - subscription.usage.percentUsed（周额度已用百分比）
//    - subscription.usage.resetsAt（Unix 秒）
//    - subscription.tier.name（套餐名）
//    - subscription.topupRowValueLabel / topupBalance（额外额度，作为第二个圆环独立展示）

import Foundation

@MainActor
final class MuseQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .muse
    let displayName = "Muse"

    static let origin = "https://muse.ai"
    static let originURL = URL(string: "https://muse.ai/")!
    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    /// 仅存内存：各浏览器 Safe Storage 派生的 AES-128 密钥，避免重复弹钥匙串密码
    private var cachedBrowserKeys: [String: Data] = [:]
    /// 仅存内存：muse.ai 响应通过 Set-Cookie 下发的续期 Cookie（合并到后续请求，防止短效 Cookie 失步）
    private var rotatedCookies: [String: String] = [:]
    /// 用户取消或拒绝钥匙串后，自动刷新不再反复弹窗，仅手动刷新时重试
    private var keychainPromptDenied: Bool = false
    private let session: URLSession

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        // 阻止自动跟随重定向，以便精准识别 302 → https://auth.muse.ai/ 登出态
        self.session = URLSession(
            configuration: config,
            delegate: SameHostRedirectDelegate(allowedHost: "muse.ai", blockAllRedirects: true),
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    func invalidateCache() {
        cachedResult = nil
        cachedAt = nil
        rotatedCookies.removeAll()
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await fetchOnce(allowKeychainPrompt: forceRefresh || !keychainPromptDenied)

        if result.windows.isEmpty {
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
                    errorMessage: result.errorMessage,
                    extraQuotaText: prev.extraQuotaText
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

    // MARK: - 主流程（支持多浏览器 / 多 Profile 依次尝试，自动跟进浏览器最新 Cookie）

    private func fetchOnce(allowKeychainPrompt: Bool) async -> QuotaWindowResult {
        let existingKeys = self.cachedBrowserKeys
        let readOutcome = await Task.detached(priority: .utility) {
            MuseBrowserAuth.readLiveSessions(
                cachedKeys: existingKeys,
                allowKeychainPrompt: allowKeychainPrompt
            )
        }.value

        let sessions: [MuseBrowserAuth.BrowserSession]
        switch readOutcome {
        case .sessions(let list, let updatedKeys):
            self.cachedBrowserKeys = updatedKeys
            self.keychainPromptDenied = false
            sessions = list
        case .keychainDenied(let msg):
            self.keychainPromptDenied = true
            return unknown(msg)
        case .empty(let msg):
            return unknown(msg)
        }

        var hadSignedOut = false
        for browserSession in sessions {
            let effectiveCookie = mergedCookieHeader(base: browserSession.cookieHeader)
            switch await fetchWithCookie(effectiveCookie) {
            case .result(let res):
                return res
            case .signedOut:
                // 若合并的旧续期 Cookie 导致失效，清掉内存覆盖再试一次浏览器原始最新 Cookie
                if !rotatedCookies.isEmpty {
                    rotatedCookies.removeAll()
                    if case .result(let retryRes) = await fetchWithCookie(browserSession.cookieHeader) {
                        return retryRes
                    }
                }
                hadSignedOut = true
                continue
            }
        }

        if hadSignedOut {
            return unknown("Muse 登录已过期，请在浏览器打开 muse.ai 重新登录")
        }
        return unknown("请在默认浏览器登录 muse.ai 后点刷新")
    }

    /// 将服务端 Set-Cookie 续期值合并到浏览器读取的基础 Cookie 之上
    private func mergedCookieHeader(base: String) -> String {
        guard !rotatedCookies.isEmpty else { return base }
        var map: [String: String] = [:]
        var order: [String] = []
        for part in base.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq])
            let val = String(trimmed[trimmed.index(after: eq)...])
            if map[name] == nil { order.append(name) }
            map[name] = val
        }
        for (name, val) in rotatedCookies {
            if map[name] == nil { order.append(name) }
            map[name] = val
        }
        return order.compactMap { name in
            guard let val = map[name] else { return nil }
            return "\(name)=\(val)"
        }.joined(separator: "; ")
    }

    /// 吸收 muse.ai 响应里的 Set-Cookie（仅存内存，不落盘日志）
    private func absorbSetCookies(from http: HTTPURLResponse) {
        var headerFields: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headerFields[ks] = vs
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: Self.originURL)
        let now = Date()
        for c in cookies {
            let domain = c.domain.lowercased()
            guard domain == "muse.ai" || domain == ".muse.ai" else { continue }
            if let exp = c.expiresDate, exp <= now {
                rotatedCookies.removeValue(forKey: c.name)
            } else if !c.value.isEmpty {
                rotatedCookies[c.name] = c.value
            }
        }
    }

    private enum SessionAttempt {
        case result(QuotaWindowResult)
        case signedOut
    }

    private func fetchWithCookie(_ cookie: String) async -> SessionAttempt {
        var actionID = UserDefaults.standard.string(forKey: MuseBrowserAuth.actionIDDefaultsKey)
        var httpResp: (status: Int, location: String?, body: String)?

        // 1. 优先用缓存 Action ID 请求
        if let cachedID = actionID, !cachedID.isEmpty {
            switch await postSubscription(cookie: cookie, actionID: cachedID) {
            case .success(let resp):
                if Self.isSignedOut(status: resp.status, location: resp.location) {
                    return .signedOut
                }
                if !Self.needsRediscovery(status: resp.status, location: resp.location) {
                    httpResp = resp
                } else {
                    if !Task.isCancelled {
                        UserDefaults.standard.removeObject(forKey: MuseBrowserAuth.actionIDDefaultsKey)
                    }
                    actionID = nil
                }
            case .failure(let msg):
                // 普通网络错误 / 超时 / 限流：不丢弃缓存 Action ID，也不触发全量扫描
                return .result(unknown(msg))
            }
        }

        // 2. 无缓存或 Action ID 失效（400/404/409）：有限发现新 ID 并重试一次
        if httpResp == nil {
            switch await discoverActionID(cookie: cookie) {
            case .found(let newID):
                actionID = newID
                switch await postSubscription(cookie: cookie, actionID: newID) {
                case .success(let fresh):
                    if Self.isSignedOut(status: fresh.status, location: fresh.location) {
                        return .signedOut
                    }
                    if Self.needsRediscovery(status: fresh.status, location: fresh.location) {
                        if !Task.isCancelled {
                            UserDefaults.standard.removeObject(forKey: MuseBrowserAuth.actionIDDefaultsKey)
                        }
                        return .result(unknown("Muse 接口已变更，无法识别 Action ID"))
                    }
                    httpResp = fresh
                case .failure(let msg):
                    return .result(unknown(msg))
                }
            case .signedOut:
                return .signedOut
            case .failure(let msg):
                return .result(unknown(msg))
            }
        }

        guard let resp = httpResp else {
            return .result(unknown("获取 Muse 额度失败"))
        }
        if resp.status == 429 {
            return .result(unknown("请求过于频繁（429）"))
        }
        guard resp.status == 200 else {
            return .result(unknown("muse.ai 返回 \(resp.status)"))
        }

        let parsed = parseRSC(body: resp.body)
        if !Task.isCancelled, !parsed.windows.isEmpty, let validID = actionID {
            // 仅在解析成功后持久化 Action ID
            UserDefaults.standard.set(validID, forKey: MuseBrowserAuth.actionIDDefaultsKey)
        }
        return .result(parsed)
    }

    // MARK: - Server Action 请求

    private enum PostOutcome {
        case success((status: Int, location: String?, body: String))
        case failure(String)
    }

    private func postSubscription(cookie: String, actionID: String) async -> PostOutcome {
        var req = URLRequest(url: Self.originURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 18
        req.assumesHTTP3Capable = false
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("text/x-component", forHTTPHeaderField: "Accept")
        req.setValue(actionID, forHTTPHeaderField: "Next-Action")
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue(MuseBrowserAuth.fetchUserAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = Data("[{\"includeAgreement\":true}]".utf8)

        // 代理/网络抖动或 5xx 时温和重试最多 2 次（0.6s / 1.2s），避免冷启动连接瞬断误报
        for attempt in 0..<3 {
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    return .failure("响应异常")
                }
                absorbSetCookies(from: http)
                if http.statusCode >= 500 && attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 600_000_000)
                    continue
                }
                let loc = http.value(forHTTPHeaderField: "Location")
                let body = String(data: data, encoding: .utf8) ?? ""
                return .success((http.statusCode, loc, body))
            } catch let err as URLError {
                if err.code == .cancelled || Task.isCancelled {
                    return .failure("请求已取消")
                }
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 600_000_000)
                    continue
                }
                NSLog("[一见] Muse post error (%ld): %@", err.code.rawValue, err.localizedDescription)
                return .failure(Self.describeURLError(err))
            } catch {
                if Task.isCancelled { return .failure("请求已取消") }
                NSLog("[一见] Muse post error: %@", error.localizedDescription)
                return .failure("网络请求失败")
            }
        }
        return .failure("网络请求失败")
    }

    private static func describeURLError(_ err: URLError) -> String {
        switch err.code {
        case .timedOut:
            return "请求超时，请点重试"
        case .notConnectedToInternet, .networkConnectionLost:
            return "网络连接中断，请点重试"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "无法连接 muse.ai（请检查代理）"
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return "TLS 握手失败（请检查代理/加速）"
        default:
            return "网络失败（\(err.code.rawValue)）"
        }
    }

    // MARK: - Action ID 有限发现（移植自 CodexBar museai.js）

    private enum DiscoveryOutcome {
        case found(String)
        case signedOut
        case failure(String)
    }

    private func discoverActionID(cookie: String) async -> DiscoveryOutcome {
        var pageReq = URLRequest(url: Self.originURL)
        pageReq.httpMethod = "GET"
        pageReq.timeoutInterval = 15
        pageReq.assumesHTTP3Capable = false
        pageReq.setValue(cookie, forHTTPHeaderField: "Cookie")
        pageReq.setValue("text/html", forHTTPHeaderField: "Accept")
        pageReq.setValue(MuseBrowserAuth.fetchUserAgent, forHTTPHeaderField: "User-Agent")

        let pageHTML: String
        do {
            let (data, response) = try await session.data(for: pageReq)
            guard let http = response as? HTTPURLResponse else {
                return .failure("首页响应异常")
            }
            let loc = http.value(forHTTPHeaderField: "Location")
            if Self.isSignedOut(status: http.statusCode, location: loc) {
                return .signedOut
            }
            if http.statusCode == 429 {
                return .failure("请求过于频繁（429）")
            }
            guard http.statusCode == 200 else {
                return .failure("muse.ai 首页返回 \(http.statusCode)")
            }
            pageHTML = String(data: data, encoding: .utf8) ?? ""
        } catch let err as URLError where err.code == .timedOut {
            return .failure("发现 Action ID 超时")
        } catch {
            return .failure("发现 Action ID 网络失败")
        }

        // 限制最多扫描 96 个页面 chunk，每批 8 个并发，不带 Cookie，总大小上限 8MB
        let paths = Array(Self.extractChunkPaths(from: pageHTML).prefix(96))
        var accumulated = ""
        let maxBytes = 8 * 1024 * 1024

        var idx = 0
        while idx < paths.count {
            let batch = Array(paths[idx..<min(idx + 8, paths.count)])
            idx += 8

            let bodies = await fetchChunks(batch)
            for b in bodies {
                // 若主 chunk 里直接包含 fetchSubscriptionAction，直接命中
                if let direct = Self.extractActionID(from: b) {
                    return .found(direct)
                }
                accumulated += "\n" + b
            }
            if accumulated.utf8.count > maxBytes {
                return .failure("无法定位 Muse Action ID（体积超限）")
            }

            if let moduleID = Self.firstCapture(pattern: "\\.A\\((\\d+)\\)\\.then\\(\\(\\{[^}]*Settings", in: accumulated),
               let loaderList = Self.firstCapture(
                    pattern: "[,{\\[]\(moduleID),\\w+=>\\{\\w+\\.v\\(\\w+=>Promise\\.all\\(\\[([^\\]]*)",
                    in: accumulated
               ) {
                let settingsPaths = Array(Self.extractChunkPaths(from: loaderList).prefix(32))
                var j = 0
                while j < settingsPaths.count {
                    let sBatch = Array(settingsPaths[j..<min(j + 8, settingsPaths.count)])
                    j += 8
                    let sBodies = await fetchChunks(sBatch)
                    for body in sBodies {
                        if let foundID = Self.extractActionID(from: body) {
                            return .found(foundID)
                        }
                    }
                }
                break
            }
        }

        return .failure("未找到 Muse 订阅 Action ID（网页结构可能已更新）")
    }

    private func fetchChunks(_ paths: [String]) async -> [String] {
        let sessionRef = self.session
        return await withTaskGroup(of: String.self) { group in
            for path in paths {
                guard let url = URL(string: "\(Self.origin)\(path)") else { continue }
                group.addTask {
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.timeoutInterval = 10
                    req.assumesHTTP3Capable = false
                    req.setValue("*/*", forHTTPHeaderField: "Accept")
                    req.setValue(MuseBrowserAuth.fetchUserAgent, forHTTPHeaderField: "User-Agent")
                    // 静态 chunk 不发送 Cookie
                    guard let (data, response) = try? await sessionRef.data(for: req),
                          let http = response as? HTTPURLResponse,
                          http.statusCode == 200,
                          let text = String(data: data, encoding: .utf8) else {
                        return ""
                    }
                    return text
                }
            }
            var out: [String] = []
            for await item in group {
                if !item.isEmpty { out.append(item) }
            }
            return out
        }
    }

    // MARK: - React Flight (text/x-component) 解析

    private func parseRSC(body: String) -> QuotaWindowResult {
        var sub: [String: Any]?
        for line in body.components(separatedBy: .newlines) {
            guard let jsonStr = Self.firstCapture(pattern: "^[0-9a-f]+:(\\{.*\\})\\s*$", in: line),
                  let data = jsonStr.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (row["success"] as? Bool) == true,
                  let subscription = row["subscription"] as? [String: Any] else {
                continue
            }
            sub = subscription
            break
        }

        guard let sub,
              let usage = sub["usage"] as? [String: Any],
              let used = Self.number(usage["percentUsed"]) else {
            return unknown("返回结构无法解析（可能未登录或已变更）")
        }

        let clampedUsed = min(max(used, 0), 100)
        let resetAt: Date? = Self.number(usage["resetsAt"]).map { v in
            v > 1e12 ? Date(timeIntervalSince1970: v / 1000) : Date(timeIntervalSince1970: v)
        }

        let tierName = (sub["tier"] as? [String: Any])?["name"] as? String
        let usageRowLabel = sub["usageRowLabel"] as? String
        let rawPlan = (tierName?.isEmpty == false ? tierName : usageRowLabel)
        let planType = rawPlan.map { Self.cleanPlanName($0) }

        let weeklyWindow = UsageWindow(
            limitWindowSeconds: 7 * 86400,
            usedPercent: clampedUsed,
            resetAt: resetAt,
            resetAfterSeconds: resetAt.map { max(0, Int($0.timeIntervalSinceNow)) }
        )

        var windows: [UsageWindow] = [weeklyWindow]
        var fallbackExtraText: String? = nil

        // 额外额度（top-up）：有明确余额/百分比时作为第二个独立圆环展示，排在周窗右侧
        if let topupWindow = Self.parseTopupWindow(from: sub) {
            windows.append(topupWindow)
        } else {
            fallbackExtraText = Self.parseTopupText(from: sub)
        }

        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: windows,
            planType: planType,
            limitReached: clampedUsed >= 100,
            status: QuotaStatus.tier(remainingPercent: 100 - clampedUsed),
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil,
            extraQuotaText: fallbackExtraText
        )
    }

    /// 去掉套餐名里重复的 "Muse " 前缀（如 "Muse 免费版" → "免费版"），避免双环版式下标题截断
    nonisolated private static func cleanPlanName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("muse ") {
            let rest = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return rest }
        }
        return trimmed
    }

    /// 将 Muse 额外额度（top-up）转为第二个独立圆环窗口
    nonisolated private static func parseTopupWindow(from sub: [String: Any]) -> UsageWindow? {
        let label = (sub["topupRowValueLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        // 优先用数值字段 topupBalance / topupTotal 精确计算已用百分比
        var usedPercent: Double?
        if let balance = number(sub["topupBalance"]),
           let total = number(sub["topupTotal"]),
           total > 0 {
            usedPercent = min(max((total - balance) / total * 100.0, 0), 100)
        } else if let label,
                  let pctStr = firstCapture(pattern: "(\\d+(?:\\.\\d+)?)%", in: label),
                  let pct = Double(pctStr) {
            usedPercent = min(max(pct, 0), 100)
        }

        guard let used = usedPercent else { return nil }

        let subtitle = parseTopupShortSubtitle(from: sub, label: label)
        // limitWindowSeconds 设为大值，确保按时长排序时始终排在 7 天窗右侧
        return UsageWindow(
            limitWindowSeconds: 999_999_999,
            usedPercent: used,
            resetAt: nil,
            resetAfterSeconds: nil,
            customLabel: "额外",
            customSubtitle: subtitle
        )
    }

    /// 提炼额外额度左侧短文案（如 "剩 250 亿" / "2.8B 剩" / "永不过期"）
    nonisolated private static func parseTopupShortSubtitle(from sub: [String: Any], label: String?) -> String {
        if let label, !label.isEmpty {
            // 中文文案如 "已使用 0%（剩余 250 亿个口令）" → "剩 250 亿"
            if let cnAmount = firstCapture(pattern: "剩余\\s*([0-9.]+\\s*[万亿千百kKmMbBtT]?)", in: label) {
                let clean = cnAmount.replacingOccurrences(of: " ", with: "")
                if !clean.isEmpty { return "剩 \(clean)" }
            }
            // 英文文案如 "0% used (2.8B tokens left)" → "剩 2.8B"
            if let enAmount = firstCapture(pattern: "\\(([0-9.]+\\s*[kKmMbBtT]?)\\s+tokens\\s+left\\)", in: label) {
                let clean = enAmount.replacingOccurrences(of: " ", with: "")
                if !clean.isEmpty { return "剩 \(clean)" }
            }
        }
        if let balance = number(sub["topupBalance"]),
           let total = number(sub["topupTotal"]),
           total > 0 {
            return String(format: "$%.2f", balance / 1_000_000.0)
        }
        return "永不过期"
    }

    nonisolated private static func parseTopupText(from sub: [String: Any]) -> String? {
        let label = (sub["topupRowValueLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let label, !label.isEmpty {
            if let tokens = firstCapture(pattern: "\\(([^()]+ tokens left)\\)", in: label) {
                return "额外 \(tokens)"
            }
            return "额外 \(label)"
        }
        if let balance = number(sub["topupBalance"]),
           let total = number(sub["topupTotal"]),
           total > 0 {
            return String(format: "额外 $%.2f 剩余", balance / 1_000_000.0)
        }
        return nil
    }

    // MARK: - 静态工具

    nonisolated private static func isSignedOut(status: Int, location: String?) -> Bool {
        if status == 401 || status == 403 { return true }
        if let loc = location?.lowercased(), loc.hasPrefix("https://auth.muse.ai/") { return true }
        return false
    }

    nonisolated private static func needsRediscovery(status: Int, location: String?) -> Bool {
        !isSignedOut(status: status, location: location) && (status == 400 || status == 404 || status == 409)
    }

    nonisolated private static func extractChunkPaths(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "static/(?:immutable/)?chunks/[\\w~.-]+\\.js") else {
            return []
        }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let path = "/_next/\(text[range])"
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    nonisolated private static func extractActionID(from body: String) -> String? {
        firstCapture(pattern: "\"([0-9a-f]{40,})\",[^\"]{0,200}\"fetchSubscriptionAction\"", in: body)
    }

    nonisolated private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    nonisolated private static func number(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private func unknown(_ message: String) -> QuotaWindowResult {
        NSLog("[一见] Muse status unknown: %@", message)
        return QuotaWindowResult(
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
