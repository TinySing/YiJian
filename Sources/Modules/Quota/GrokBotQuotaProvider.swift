// GrokBotQuotaProvider.swift — Grok Bot 周额度（只读，参考 grok-bot-usage / ai-usagebar）
//
// 取数链路：
// 1. 只读 ~/Library/Application Support/Grok Bot/sand-secrets.json
//    结合 macOS 钥匙串（service="Grok Bot Safe Storage", account="Grok Bot Key"）
//    按 Chromium/Electron OSCrypt v10/v11（PBKDF2-SHA1 1003 轮 + AES-128-CBC）解密 access_token。
//    兜底：若本机装有 gbu CLI（~/.gbu/accounts.json），也可只读其当前账号 token。
// 2. POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus
//    Connect-Protocol-Version: 1 + Authorization: Bearer <token> + x-cursor-checksum 等请求头
// 3. 解析 usagePercent / nextResetTimestampUtc / grokPlanLabel / hasAvailableUsage
//
// 安全约束：
// - 凭证只读，不落盘、不进日志、不进 UI、不修改 sand-secrets.json、不自动刷新顶掉客户端登录态。
// - 字段缺失返回 unknown，绝不静默归零。

import Foundation
import CommonCrypto

@MainActor
final class GrokBotQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .grokbot
    let displayName = "Grok Bot"

    static let usageEndpoint = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus")!
    static let keychainService = "Grok Bot Safe Storage"
    static let keychainAccount = "Grok Bot Key"
    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    /// 仅存内存：Grok Bot Safe Storage 派生出的 AES-128 密钥（本机固定不变，避免每次刷新重复弹钥匙串密码）
    private var cachedDerivedKey: Data?
    /// 用户取消或拒绝钥匙串后，自动/悬停刷新不再反复弹窗，仅手动点刷新时重试
    private var keychainPromptDenied: Bool = false
    private let session: URLSession

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: config, delegate: SameHostRedirectDelegate(allowedHost: "api2.cursor.sh"), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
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

    // MARK: - 请求

    private func fetchOnce(allowKeychainPrompt: Bool) async -> QuotaWindowResult {
        let existingKey = self.cachedDerivedKey
        let credResult = await Task.detached(priority: .utility) {
            Self.readAccessToken(cachedKey: existingKey, allowKeychainPrompt: allowKeychainPrompt)
        }.value

        let token: String
        switch credResult {
        case .success(let t, let derivedKey):
            token = t
            if let derivedKey {
                self.cachedDerivedKey = derivedKey
            }
            self.keychainPromptDenied = false
        case .keychainDenied(let msg):
            self.keychainPromptDenied = true
            return unknown(msg)
        case .failure(let msg):
            return unknown(msg)
        }

        var req = URLRequest(url: Self.usageEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.makeChecksum(), forHTTPHeaderField: "x-cursor-checksum")
        req.setValue("sand", forHTTPHeaderField: "x-cursor-client-type")
        req.setValue("0.1.0", forHTTPHeaderField: "x-cursor-client-version")
        req.setValue("prod", forHTTPHeaderField: "x-sand-box-namespace")
        req.setValue("true", forHTTPHeaderField: "x-ghost-mode")
        req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "x-request-id")
        req.httpBody = Data("{}".utf8)

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return unknown("响应异常")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return unknown("登录已过期，请打开 Grok Bot 重新登录")
            }
            if http.statusCode == 429 {
                return unknown("请求过于频繁（429）")
            }
            guard http.statusCode == 200 else {
                return unknown("接口返回 \(http.statusCode)")
            }
            return parse(data: data)
        } catch let err as URLError where err.code == .timedOut {
            return unknown("请求超时")
        } catch {
            return unknown("网络请求失败")
        }
    }

    // MARK: - 解析

    private func parse(data: Data) -> QuotaWindowResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unknown("返回结构无法解析")
        }

        // usagePercent 必须明确存在，缺失不得静默归零
        guard let used = Self.number(root["usagePercent"]) else {
            return unknown("无可用额度字段")
        }

        let hasAvailable = root["hasAvailableUsage"] as? Bool
        let limitReached = (hasAvailable == false) || (used >= 100)
        let planLabel = (root["grokPlanLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resetAt = Self.parseResetTime(root["nextResetTimestampUtc"])

        let window = UsageWindow(
            limitWindowSeconds: 7 * 86400,
            usedPercent: min(max(used, 0), 999),
            resetAt: resetAt,
            resetAfterSeconds: resetAt.map { max(0, Int($0.timeIntervalSinceNow)) },
            customLabel: "每周"
        )

        let status: QuotaStatus = limitReached ? .overdraft : QuotaStatus.tier(remainingPercent: 100 - used)

        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [window],
            planType: (planLabel?.isEmpty == false) ? planLabel : nil,
            limitReached: limitReached,
            status: status,
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil
        )
    }

    // MARK: - 凭证读取与 Electron OSCrypt 解密（只读）

    private enum CredOutcome {
        case success(String, Data?)
        case keychainDenied(String)
        case failure(String)
    }

    nonisolated private static func readAccessToken(cachedKey: Data?, allowKeychainPrompt: Bool) -> CredOutcome {
        let secretsPath = ("~/Library/Application Support/Grok Bot/sand-secrets.json" as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: secretsPath) {
            switch readFromSandSecrets(path: secretsPath, cachedKey: cachedKey, allowKeychainPrompt: allowKeychainPrompt) {
            case .success(let token, let key):
                return .success(token, key)
            case .keychainDenied(let msg):
                if let gbuToken = readFromGbuStore() {
                    return .success(gbuToken, nil)
                }
                return .keychainDenied(msg)
            case .failure(let msg):
                // 尝试 gbu 兜底（若用户已用 gbu 登录）
                if let gbuToken = readFromGbuStore() {
                    return .success(gbuToken, nil)
                }
                return .failure(msg)
            }
        }

        if let gbuToken = readFromGbuStore() {
            return .success(gbuToken, nil)
        }
        return .failure("未检测到 Grok Bot 客户端")
    }

    nonisolated private static func readFromSandSecrets(path: String, cachedKey: Data?, allowKeychainPrompt: Bool) -> CredOutcome {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure("无法读取 sand-secrets.json")
        }

        guard let encAccess = extractEncryptedAccessToken(from: root) else {
            return .failure("Grok Bot 未登录")
        }

        // 若某些版本直接存了明文 JWT，直接提取
        if let plainJWT = extractJWT(from: encAccess) {
            return .success(plainJWT, nil)
        }

        // 1. 优先复用本次运行已缓存在内存中的派生密钥（不再碰钥匙串、不再弹密码框）
        if let key = cachedKey,
           let decrypted = decryptOSCrypt(base64Blob: encAccess, key: key),
           let jwt = extractJWT(from: decrypted) {
            return .success(jwt, key)
        }

        // 2. 若上次钥匙串被拒且当前非用户主动手动刷新，不反复弹密码框
        guard allowKeychainPrompt else {
            return .keychainDenied("需要钥匙串授权（请点刷新并选择「始终允许」）")
        }

        guard let keychainPassword = readKeychainPassword(service: keychainService, account: keychainAccount, timeout: 45) else {
            return .keychainDenied("未获得钥匙串权限（请点刷新并选择「始终允许」）")
        }

        guard let derivedKey = pbkdf2SHA1(password: keychainPassword, salt: "saltysalt", rounds: 1003, keyLength: kCCKeySizeAES128) else {
            return .failure("密钥派生失败")
        }

        guard let decrypted = decryptOSCrypt(base64Blob: encAccess, key: derivedKey),
              let jwt = extractJWT(from: decrypted) else {
            return .failure("凭证解密失败（格式已变更？）")
        }

        return .success(jwt, derivedKey)
    }

    /// 兼容 cursor-accounts 为 JSON 字符串、字典或扁平结构的多种格式
    nonisolated private static func extractEncryptedAccessToken(from root: [String: Any]) -> String? {
        var accountsRoot: [String: Any]?
        if let rawStr = root["cursor-accounts"] as? String,
           let rawData = rawStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
            accountsRoot = parsed
        } else if let dict = root["cursor-accounts"] as? [String: Any] {
            accountsRoot = dict
        }

        if let acc = accountsRoot, let accounts = acc["accounts"] as? [String: Any] {
            if let active = acc["active"] as? String,
               let activeAcct = accounts[active] as? [String: Any],
               let token = activeAcct["cursor-access-token"] as? String,
               !token.isEmpty {
                return token
            }
            for value in accounts.values {
                if let acct = value as? [String: Any],
                   let token = acct["cursor-access-token"] as? String,
                   !token.isEmpty {
                    return token
                }
            }
        }

        if let flat = root["cursor-access-token"] as? String, !flat.isEmpty {
            return flat
        }
        return nil
    }

    /// 兜底：若用户已使用开源 gbu CLI 登录，只读 ~/.gbu/accounts.json 的 active token
    nonisolated private static func readFromGbuStore() -> String? {
        let path = ("~/.gbu/accounts.json" as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let activeName = root["_active"] as? String,
           let acct = root[activeName] as? [String: Any],
           let token = acct["accessToken"] as? String,
           !token.isEmpty {
            return token
        }

        for (key, value) in root where !key.hasPrefix("_") {
            if let acct = value as? [String: Any],
               let token = acct["accessToken"] as? String,
               !token.isEmpty {
                return token
            }
        }
        return nil
    }

    /// 通过 /usr/bin/security 读取钥匙串（带超时，防止弹窗长期挂死）
    nonisolated private static func readKeychainPassword(service: String, account: String, timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", account, "-s", service, "-w"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }

        do {
            try process.run()
        } catch {
            return nil
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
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

    nonisolated private static func pbkdf2SHA1(password: String, salt: String, rounds: UInt32, keyLength: Int) -> Data? {
        let passwordBytes = Array(password.utf8)
        let saltBytes = Array(salt.utf8)
        var derived = Data(count: keyLength)

        let status = derived.withUnsafeMutableBytes { derivedBuf -> Int32 in
            guard let derivedPtr = derivedBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return Int32(kCCParamError)
            }
            return passwordBytes.withUnsafeBufferPointer { pwdBuf in
                saltBytes.withUnsafeBufferPointer { saltBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwdBuf.baseAddress?.withMemoryRebound(to: Int8.self, capacity: passwordBytes.count) { $0 },
                        passwordBytes.count,
                        saltBuf.baseAddress,
                        saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        rounds,
                        derivedPtr,
                        keyLength
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    /// 解密 Electron safeStorage v10/v11 AES-128-CBC（IV = 16 个 0x20）
    nonisolated private static func decryptOSCrypt(base64Blob: String, key: Data) -> String? {
        guard let raw = Data(base64Encoded: base64Blob), raw.count > 3 else { return nil }
        let prefix = String(data: raw.prefix(3), encoding: .utf8)
        let ciphertext = (prefix == "v10" || prefix == "v11") ? raw.dropFirst(3) : raw
        guard !ciphertext.isEmpty else { return nil }

        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var outBytes = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var outLength: size_t = 0

        let status: CCCryptorStatus = outBytes.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            ciphertext.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { return nil }
        let plain = outBytes.prefix(outLength)
        return String(data: plain, encoding: .utf8)
    }

    nonisolated private static func extractJWT(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "eyJ[A-Za-z0-9_-]+\\.eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        return String(text[range])
    }

    // MARK: - 工具

    /// 参考 gbu.mjs 生成 x-cursor-checksum 请求头
    nonisolated private static func makeChecksum() -> String {
        let ks = UInt64(Date().timeIntervalSince1970 * 1000.0) / 1_000_000
        var bytes: [UInt8] = [
            UInt8((ks >> 40) & 0xFF),
            UInt8((ks >> 32) & 0xFF),
            UInt8((ks >> 24) & 0xFF),
            UInt8((ks >> 16) & 0xFF),
            UInt8((ks >> 8) & 0xFF),
            UInt8(ks & 0xFF)
        ]
        var prev: UInt8 = 165
        for i in 0..<bytes.count {
            let c = bytes[i]
            bytes[i] = (c ^ prev) &+ UInt8(i & 0xFF)
            prev = bytes[i]
        }
        let b64url = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return b64url + UUID().uuidString.lowercased()
    }

    nonisolated private static func number(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    nonisolated private static func parseResetTime(_ raw: Any?) -> Date? {
        if let text = raw as? String {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fmt.date(from: text) { return d }
            fmt.formatOptions = [.withInternetDateTime]
            if let d = fmt.date(from: text) { return d }
            if let v = Double(text) {
                return v > 1e12 ? Date(timeIntervalSince1970: v / 1000) : Date(timeIntervalSince1970: v)
            }
            return nil
        }
        if let v = number(raw) {
            return v > 1e12 ? Date(timeIntervalSince1970: v / 1000) : Date(timeIntervalSince1970: v)
        }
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

/// 阻止跨域名重定向，防止 Authorization / Cookie 泄露到非目标域名
final class SameHostRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let allowedHost: String
    private let blockAllRedirects: Bool

    init(allowedHost: String, blockAllRedirects: Bool = false) {
        self.allowedHost = allowedHost.lowercased()
        self.blockAllRedirects = blockAllRedirects
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if blockAllRedirects {
            completionHandler(nil)
            return
        }
        if let host = request.url?.host?.lowercased(), host == allowedHost {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}
