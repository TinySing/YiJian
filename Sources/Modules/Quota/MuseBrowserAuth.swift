// MuseBrowserAuth.swift — Muse (muse.ai) 默认浏览器登录 + 实时读取浏览器 Cookie
//
// 不再弹内置 WKWebView 窗口：
// 1. 点击登录直接用系统默认浏览器打开 https://muse.ai；
// 2. 每次刷新直接只读 Chrome / Arc / Brave / Edge 最新 Cookies 数据库（含 WAL），
//    自动跟进浏览器里的最新登录态与 Cookie 轮换，不再因一次性静态快照而很快过期；
// 3. 钥匙串派生出的 AES 密钥缓存在纯内存中（不落盘），首次「始终允许」后永不再弹密码框。

import AppKit
import Foundation
import CommonCrypto

enum MuseBrowserAuth {
    static let targetOrigin = URL(string: "https://muse.ai")!
    static let fetchUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
    static let actionIDDefaultsKey = "yijian.muse.cachedActionID"

    /// 使用系统默认浏览器打开 muse.ai 进行登录
    @MainActor
    static func openInDefaultBrowser() {
        NSWorkspace.shared.open(targetOrigin)
    }

    struct BrowserSpec {
        let name: String
        let baseDir: String
        let keychainService: String
    }

    static let browsers: [BrowserSpec] = [
        BrowserSpec(name: "Chrome", baseDir: "~/Library/Application Support/Google/Chrome", keychainService: "Chrome Safe Storage"),
        BrowserSpec(name: "Arc",    baseDir: "~/Library/Application Support/Arc/User Data", keychainService: "Arc Safe Storage"),
        BrowserSpec(name: "Brave",  baseDir: "~/Library/Application Support/BraveSoftware/Brave-Browser", keychainService: "Brave Safe Storage"),
        BrowserSpec(name: "Edge",   baseDir: "~/Library/Application Support/Microsoft Edge", keychainService: "Microsoft Edge Safe Storage"),
    ]

    struct BrowserSession {
        let browserName: String
        let cookieHeader: String
    }

    enum ReadOutcome {
        case sessions([BrowserSession], updatedKeys: [String: Data])
        case keychainDenied(String)
        case empty(String)
    }

    /// 快速检测本机浏览器数据库里是否存在 muse.ai 的 Cookie（不碰钥匙串）
    static func hasAnyBrowserCookiesFile() -> Bool {
        for spec in browsers {
            for db in findCookieDatabases(in: spec.baseDir) {
                let (_, rows) = readRawMuseRows(from: db)
                if !rows.isEmpty { return true }
            }
        }
        return false
    }

    /// 实时从 Chrome / Arc / Brave / Edge 读取所有包含 muse.ai Cookie 的 profile 会话
    static func readLiveSessions(
        cachedKeys: [String: Data],
        allowKeychainPrompt: Bool
    ) -> ReadOutcome {
        var sessions: [BrowserSession] = []
        var keys = cachedKeys
        var sawMuseRows = false
        var keychainBlocked = false
        var lastError = "未在浏览器中找到 muse.ai 登录态（请在浏览器登录 muse.ai）"

        for spec in browsers {
            let dbFiles = findCookieDatabases(in: spec.baseDir)
            if dbFiles.isEmpty { continue }

            // 先检查数据库里是否有 muse.ai Cookie，有才读钥匙串，避免无谓弹窗
            var candidateProfiles: [(dbVersion: Int, rows: [RawCookieRow])] = []
            for db in dbFiles {
                let (ver, rows) = readRawMuseRows(from: db)
                if !rows.isEmpty {
                    sawMuseRows = true
                    candidateProfiles.append((ver, rows))
                }
            }
            guard !candidateProfiles.isEmpty else { continue }

            let aesKey: Data
            if let existing = keys[spec.keychainService] {
                aesKey = existing
            } else {
                guard allowKeychainPrompt else {
                    keychainBlocked = true
                    lastError = "需要 \(spec.name) 钥匙串授权（请点刷新并选择「始终允许」）"
                    continue
                }
                guard let secret = readKeychainPassword(service: spec.keychainService, timeout: 45) else {
                    keychainBlocked = true
                    lastError = "未获得 \(spec.name) 钥匙串权限（请点刷新并选择「始终允许」）"
                    continue
                }
                guard let derived = pbkdf2SHA1(password: secret, salt: "saltysalt", rounds: 1003, keyLength: kCCKeySizeAES128) else {
                    lastError = "\(spec.name) 密钥派生失败"
                    continue
                }
                keys[spec.keychainService] = derived
                aesKey = derived
            }

            for profile in candidateProfiles {
                var seenNames = Set<String>()
                var pairs: [String] = []
                for row in profile.rows {
                    guard seenNames.insert(row.name).inserted else { continue }
                    guard let value = decryptCookieValue(row: row, key: aesKey, dbVersion: profile.dbVersion),
                          !value.isEmpty else { continue }
                    pairs.append("\(row.name)=\(value)")
                }
                if !pairs.isEmpty {
                    sessions.append(BrowserSession(
                        browserName: spec.name,
                        cookieHeader: pairs.joined(separator: "; ")
                    ))
                }
            }
        }

        if !sessions.isEmpty {
            return .sessions(sessions, updatedKeys: keys)
        }
        if keychainBlocked {
            return .keychainDenied(lastError)
        }
        if !sawMuseRows {
            return .empty("请在默认浏览器登录 muse.ai 后点刷新")
        }
        return .empty(lastError)
    }

    // MARK: - SQLite 只读提取（复制 DB + WAL + SHM 到临时文件，避免锁浏览器库）

    private struct RawCookieRow {
        let hostKey: String
        let name: String
        let plainValue: String
        let encryptedHex: String
    }

    private static func findCookieDatabases(in baseDir: String) -> [String] {
        let expanded = (baseDir as NSString).expandingTildeInPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: expanded) else { return [] }

        var profiles = ["Default"]
        if let items = try? fm.contentsOfDirectory(atPath: expanded) {
            let extra = items.filter { $0.hasPrefix("Profile ") }.sorted()
            profiles.append(contentsOf: extra)
        }

        var dbs: [String] = []
        for p in profiles {
            let path = (expanded as NSString).appendingPathComponent("\(p)/Cookies")
            if fm.fileExists(atPath: path) {
                dbs.append(path)
            }
        }
        return dbs
    }

    private static func readRawMuseRows(from dbPath: String) -> (Int, [RawCookieRow]) {
        let fm = FileManager.default
        let tempDir = NSTemporaryDirectory()
        let prefix = "yijian_muse_cookies_\(UUID().uuidString)"
        let tempDB = (tempDir as NSString).appendingPathComponent(prefix)
        defer {
            try? fm.removeItem(atPath: tempDB)
            try? fm.removeItem(atPath: tempDB + "-wal")
            try? fm.removeItem(atPath: tempDB + "-shm")
        }

        do {
            try fm.copyItem(atPath: dbPath, toPath: tempDB)
            if fm.fileExists(atPath: dbPath + "-wal") {
                try? fm.copyItem(atPath: dbPath + "-wal", toPath: tempDB + "-wal")
            }
            if fm.fileExists(atPath: dbPath + "-shm") {
                try? fm.copyItem(atPath: dbPath + "-shm", toPath: tempDB + "-shm")
            }
        } catch {
            return (0, [])
        }

        let verOut = runSQLite(dbPath: tempDB, sql: "SELECT value FROM meta WHERE key='version' LIMIT 1;")
        let dbVersion = Int(verOut?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0

        // 严格只取发往 https://muse.ai/ 的域名 Cookie，排除 auth.muse.ai 避免同名覆盖，按最近访问排序
        let sql = """
        SELECT host_key, name, value, hex(encrypted_value), expires_utc
        FROM cookies
        WHERE host_key IN ('muse.ai', '.muse.ai')
        ORDER BY last_access_utc DESC;
        """
        guard let output = runSQLite(dbPath: tempDB, sql: sql, separator: "\u{1F}") else {
            return (dbVersion, [])
        }

        let now = Date()
        var rows: [RawCookieRow] = []
        for line in output.components(separatedBy: .newlines) where !line.isEmpty {
            let cols = line.components(separatedBy: "\u{1F}")
            guard cols.count >= 5, !cols[1].isEmpty else { continue }
            let expiresUTC = Int64(cols[4]) ?? 0
            if expiresUTC > 0 {
                let unixSecs = Double(expiresUTC) / 1_000_000.0 - 11_644_473_600.0
                if Date(timeIntervalSince1970: unixSecs) <= now { continue }
            }
            rows.append(RawCookieRow(
                hostKey: cols[0],
                name: cols[1],
                plainValue: cols[2],
                encryptedHex: cols[3]
            ))
        }
        return (dbVersion, rows)
    }

    private static func runSQLite(dbPath: String, sql: String, separator: String? = nil) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        var args: [String] = []
        if let sep = separator {
            args.append(contentsOf: ["-separator", sep])
        }
        args.append(dbPath)
        args.append(sql)
        p.arguments = args

        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 钥匙串与 OSCrypt 解密

    private static func readKeychainPassword(service: String, timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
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

    private static func pbkdf2SHA1(password: String, salt: String, rounds: UInt32, keyLength: Int) -> Data? {
        let pwdBytes = Array(password.utf8)
        let saltBytes = Array(salt.utf8)
        var derived = Data(count: keyLength)
        let status = derived.withUnsafeMutableBytes { outBuf -> Int32 in
            guard let ptr = outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return Int32(kCCParamError)
            }
            return pwdBytes.withUnsafeBufferPointer { pb in
                saltBytes.withUnsafeBufferPointer { sb in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pb.baseAddress?.withMemoryRebound(to: Int8.self, capacity: pwdBytes.count) { $0 },
                        pwdBytes.count,
                        sb.baseAddress,
                        saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        rounds,
                        ptr,
                        keyLength
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    private static func decryptCookieValue(row: RawCookieRow, key: Data, dbVersion: Int) -> String? {
        if !row.plainValue.isEmpty { return row.plainValue }
        guard let raw = dataFromHex(row.encryptedHex), raw.count > 3 else { return nil }
        let prefix = String(data: raw.prefix(3), encoding: .utf8)
        guard prefix == "v10" || prefix == "v11" else {
            return String(data: raw, encoding: .utf8)
        }
        let ciphertext = raw.dropFirst(3)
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
        let plainData = Data(outBytes.prefix(outLength))

        // Chrome 130+ (meta.version >= 24) 在明文前拼了 32 字节 SHA256(host_key)
        let hostHash = sha256(row.hostKey)
        if plainData.count >= 32 && plainData.prefix(32) == hostHash {
            return String(data: plainData.dropFirst(32), encoding: .utf8)
        }
        if dbVersion >= 24 && plainData.count >= 32 {
            return String(data: plainData.dropFirst(32), encoding: .utf8)
        }
        return String(data: plainData, encoding: .utf8)
    }

    private static func sha256(_ text: String) -> Data {
        let bytes = Array(text.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256(bytes, CC_LONG(bytes.count), &hash)
        return Data(hash)
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var data = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
