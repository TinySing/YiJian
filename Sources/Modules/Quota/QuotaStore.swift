// QuotaStore.swift — 额度窗口取数 + 四态状态判定 + 多源管理
//
// 数据文件：~/Library/Application Support/YiJian/quota_config.json（provider 配置 + 启用开关 + 阈值）
//
// 启动、展开面板和手动操作时刷新。各来源并发查询并独立更新。

import Foundation
import Combine

@MainActor
final class QuotaStore: ObservableObject {

    @Published private(set) var windowResults: [UsageSource: QuotaWindowResult] = [:]
    @Published private(set) var aggregateStatus: QuotaStatus = .unknown
    @Published private(set) var isFetching: Bool = false
    @Published private(set) var lastRefreshDate: Date?
    @Published private(set) var enabledSources: Set<UsageSource> = Set(UsageSource.quotaSources)
    @Published private(set) var museConnected: Bool = false
    @Published private(set) var museImportMessage: String?
    @Published private(set) var deepSeekConfigured: Bool = false
    @Published private(set) var deepSeekUsageCurlConfigured: Bool = false
    @Published private(set) var deepSeekStatusMessage: String?
    @Published private(set) var companyModelConfigured: Bool = false
    @Published private(set) var companyModelEndpoint: String? = CompanyModelKeychainStore.redactedEndpoint
    @Published private(set) var companyModelStatusMessage: String?
    @Published var companyModelDailyLimit: Double = CompanyModelKeychainStore.dailyLimit

    /// 全局默认阈值（used_percent ≥ 此值 → low，保留兼容）
    @Published var lowThresholdPercent: Double = 80

    /// 当前已启用、按展示顺序排列的额度源
    var activeSources: [UsageSource] {
        UsageSource.quotaSources.filter { enabledSources.contains($0) }
    }

    private let configFile = JSONFile<QuotaConfigData>("quota_config.json")
    private var providers: [UsageSource: QuotaWindowProvider] = [:]
    private var pendingRefreshes: [UsageSource: PendingRefresh] = [:]
    private var lastBatchRefresh: ContinuousClock.Instant?

    private struct PendingRefresh {
        let id: UUID
        let forced: Bool
        let task: Task<Void, Never>
    }

    init() {
        loadConfig()
        setupProviders()
        Task {
            await refreshMuseConnectionStatus()
            await refreshDeepSeekKeyStatus()
            await refreshCompanyModelStatus()
        }
    }

    // MARK: - 配置加载/保存

    private func loadConfig() {
        let data = configFile.load(default: configData) { $0.schemaVersion == 1 }
        lowThresholdPercent = data.lowThresholdPercent
        let configured = Set(data.providers.map(\.source))
        let enabled = Set(data.providers.filter(\.enabled).map(\.source))
        // 新版本新增的源（旧配置文件里不存在）默认启用。
        enabledSources = Set(UsageSource.quotaSources.filter { enabled.contains($0) || !configured.contains($0) })
        if configured != Set(UsageSource.quotaSources) {
            saveConfig()
        }
    }

    private func saveConfig() {
        configFile.save(configData)
    }

    private var configData: QuotaConfigData {
        let providerConfigs: [ProviderConfig] = [
            ProviderConfig(source: .cursor, displayName: "Cursor", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.cursor), credentialPath: "钥匙串 cursor-access-token"),
            ProviderConfig(source: .grokbot, displayName: "Grok Bot", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.grokbot), credentialPath: "~/Library/Application Support/Grok Bot/sand-secrets.json"),
            ProviderConfig(source: .codex, displayName: "Codex", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.codex), credentialPath: "~/.codex/auth.json"),
            ProviderConfig(source: .antigravity, displayName: "Antigravity", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.antigravity), credentialPath: "~/.gemini/antigravity"),
            ProviderConfig(source: .muse, displayName: "Muse", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.muse), credentialPath: "默认浏览器登录（实时读取 Chrome / Arc / Edge Cookie）"),
            ProviderConfig(source: .deepseek, displayName: "DeepSeek", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.deepseek), credentialPath: "系统钥匙串 DeepSeek API Key"),
            ProviderConfig(source: .companyModel, displayName: "DeepBank", lowThresholdPercent: lowThresholdPercent, enabled: enabledSources.contains(.companyModel), credentialPath: "系统钥匙串 cURL 配置（自动查今日消耗）"),
        ]
        return QuotaConfigData(
            schemaVersion: 1,
            lowThresholdPercent: lowThresholdPercent,
            providers: providerConfigs
        )
    }

    private func setupProviders() {
        providers[.codex] = CodexQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.cursor] = CursorQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.antigravity] = AntigravityQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.grokbot] = GrokBotQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.muse] = MuseQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.deepseek] = DeepSeekQuotaProvider(lowThresholdPercent: lowThresholdPercent)
        providers[.companyModel] = CompanyModelQuotaProvider(lowThresholdPercent: lowThresholdPercent)
    }

    // MARK: - 源开关 & Muse 连接

    func setSource(_ source: UsageSource, enabled: Bool) {
        if enabled {
            enabledSources.insert(source)
        } else {
            enabledSources.remove(source)
        }
        saveConfig()
        recomputeAggregate()
        if enabled {
            Task { await refreshSingle(source, forceRefresh: false) }
        }
    }

    func refreshMuseConnectionStatus() async {
        museConnected = await Task.detached(priority: .utility) {
            MuseBrowserAuth.hasAnyBrowserCookiesFile()
        }.value
    }

    /// 用系统默认浏览器打开 muse.ai 进行登录（不再弹内置 WebView 子窗口）
    func openMuseLogin() {
        museImportMessage = "已在默认浏览器打开 muse.ai，登录完成后点「立即同步刷新」即可"
        MuseBrowserAuth.openInDefaultBrowser()
    }

    /// 立即从浏览器读取最新 muse.ai Cookie 并强制刷新额度
    func importMuseFromBrowser() {
        museImportMessage = "正在从浏览器同步最新 muse.ai 登录态并刷新…"
        Task { @MainActor in
            if !self.enabledSources.contains(.muse) {
                self.enabledSources.insert(.muse)
                self.saveConfig()
            }
            await self.refreshSingle(.muse, forceRefresh: true, resetMuseCache: true)
            if let res = self.windowResults[.muse], !res.windows.isEmpty {
                self.museImportMessage = "已从浏览器同步成功"
            } else if let err = self.windowResults[.muse]?.errorMessage {
                self.museImportMessage = err
            }
        }
    }

    func disconnectMuse() {
        UserDefaults.standard.removeObject(forKey: MuseBrowserAuth.actionIDDefaultsKey)
        replaceProvider(MuseQuotaProvider(lowThresholdPercent: lowThresholdPercent))
        museImportMessage = "已清除本地缓存；若需彻底退出请在浏览器中退出 muse.ai"
    }

    // MARK: - DeepSeek API Key 管理（系统钥匙串）

    func refreshDeepSeekKeyStatus() async {
        let (hasKey, hasUsage) = await Task.detached(priority: .utility) {
            (DeepSeekKeychainStore.hasKey(), DeepSeekUsageCurlKeychainStore.hasConfig())
        }.value
        deepSeekConfigured = hasKey
        deepSeekUsageCurlConfigured = hasUsage
    }

    func saveDeepSeekAPIKey(_ apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            deepSeekStatusMessage = "请输入有效的 API Key"
            return
        }
        deepSeekStatusMessage = "正在保存并查询余额…"
        Task { @MainActor in
            let saved = await Task.detached(priority: .userInitiated) {
                DeepSeekKeychainStore.save(apiKey: trimmed)
            }.value
            guard saved else {
                self.deepSeekStatusMessage = "写入钥匙串失败"
                return
            }
            self.deepSeekConfigured = true
            if !self.enabledSources.contains(.deepseek) {
                self.enabledSources.insert(.deepseek)
                self.saveConfig()
            }
            self.replaceProvider(DeepSeekQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
            await self.refreshSingle(.deepseek, forceRefresh: true)
            if let bal = self.windowResults[.deepseek]?.balance {
                self.deepSeekStatusMessage = "连接成功，当前余额 \(bal.currencySymbol)\(bal.formattedTotal) \(bal.currency)"
            } else if let err = self.windowResults[.deepseek]?.errorMessage {
                self.deepSeekStatusMessage = "已保存 Key，但查询失败：\(err)"
            }
        }
    }

    func clearDeepSeekAPIKey() {
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                DeepSeekKeychainStore.delete()
            }.value
            self.deepSeekConfigured = false
            self.replaceProvider(DeepSeekQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
            self.windowResults[.deepseek] = QuotaWindowResult(
                source: .deepseek,
                displayName: "DeepSeek",
                windows: [],
                planType: nil,
                limitReached: nil,
                status: .unknown,
                fetchedAt: Date(),
                expired: false,
                errorMessage: "未配置 API Key（请在设置中填写）"
            )
            self.recomputeAggregate()
            self.deepSeekStatusMessage = "已从钥匙串清除 DeepSeek API Key"
        }
    }

    /// 导入 DeepSeek 官网近 7 天花费明细 cURL（platform.deepseek.com/api/v0/usage/by_api_key/cost）
    func saveDeepSeekUsageCurl(_ rawCurl: String) {
        switch CurlCommandParser.parse(rawCurl) {
        case .failure(let err):
            deepSeekStatusMessage = err.localizedDescription
            return
        case .success(let parsed):
            deepSeekStatusMessage = "正在保存官网花费 cURL 并拉取近 7 天真实明细…"
            Task { @MainActor in
                let saved = await Task.detached(priority: .userInitiated) {
                    DeepSeekUsageCurlKeychainStore.save(parsed)
                }.value
                guard saved else {
                    self.deepSeekStatusMessage = "写入钥匙串失败"
                    return
                }
                self.deepSeekUsageCurlConfigured = true
                if !self.enabledSources.contains(.deepseek) {
                    self.enabledSources.insert(.deepseek)
                    self.saveConfig()
                }
                self.replaceProvider(DeepSeekQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
                await self.refreshSingle(.deepseek, forceRefresh: true)
                if let extra = self.windowResults[.deepseek]?.extraQuotaText, !extra.isEmpty {
                    self.deepSeekStatusMessage = extra
                } else if let bal = self.windowResults[.deepseek]?.balance, !bal.recentDailySpends.isEmpty {
                    self.deepSeekStatusMessage = "已同步官网近 \(bal.recentDailySpends.count) 天真实花费（累计 \(bal.currencySymbol)\(String(format: "%.2f", bal.recentTotalSpend))）"
                } else if let err = self.windowResults[.deepseek]?.errorMessage {
                    self.deepSeekStatusMessage = err
                }
            }
        }
    }

    func clearDeepSeekUsageCurl() {
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                DeepSeekUsageCurlKeychainStore.delete()
            }.value
            self.deepSeekUsageCurlConfigured = false
            self.replaceProvider(DeepSeekQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
            await self.refreshSingle(.deepseek, forceRefresh: true)
            self.deepSeekStatusMessage = "已清除官网消费明细 cURL（实时余额仍由 API Key 正常查询）"
        }
    }

    // MARK: - 公司模型 cURL 与每日上限管理（系统钥匙串）

    func refreshCompanyModelStatus() async {
        let configured = await Task.detached(priority: .utility) {
            CompanyModelKeychainStore.hasConfig()
        }.value
        companyModelConfigured = configured
        companyModelEndpoint = configured ? CompanyModelKeychainStore.redactedEndpoint : nil
        companyModelDailyLimit = CompanyModelKeychainStore.dailyLimit
    }

    func saveCompanyModelCurl(_ rawCurl: String) {
        switch CurlCommandParser.parse(rawCurl) {
        case .failure(let err):
            companyModelStatusMessage = err.localizedDescription
            return
        case .success(let parsed):
            companyModelStatusMessage = "正在解析保存并查询今日消耗…"
            Task { @MainActor in
                let saved = await Task.detached(priority: .userInitiated) {
                    CompanyModelKeychainStore.save(parsed)
                }.value
                guard saved else {
                    self.companyModelStatusMessage = "写入钥匙串失败"
                    return
                }
                self.companyModelConfigured = true
                self.companyModelEndpoint = parsed.redactedEndpoint
                if !self.enabledSources.contains(.companyModel) {
                    self.enabledSources.insert(.companyModel)
                    self.saveConfig()
                }
                self.replaceProvider(CompanyModelQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
                await self.refreshSingle(.companyModel, forceRefresh: true)
                if let spend = self.windowResults[.companyModel]?.dailySpend {
                    self.companyModelStatusMessage = "连接成功 · 今日已用 \(spend.currencySymbol)\(spend.formattedSpent) / \(spend.currencySymbol)\(spend.formattedLimit)（\(Int(spend.usedPercent.rounded()))%）"
                } else if let err = self.windowResults[.companyModel]?.errorMessage {
                    self.companyModelStatusMessage = "已保存 cURL，但请求失败：\(err)"
                }
            }
        }
    }

    func updateCompanyModelDailyLimit(_ limit: Double) {
        let safe = max(1, limit)
        CompanyModelKeychainStore.dailyLimit = safe
        companyModelDailyLimit = safe
        if let p = providers[.companyModel] as? CompanyModelQuotaProvider {
            p.invalidateCache()
        }
        // 若已有结果，立刻本地重算百分比无需等待网络
        if let existing = windowResults[.companyModel], let old = existing.dailySpend {
            let updatedInfo = DailySpendInfo(
                spent: old.spent,
                dailyLimit: safe,
                currencySymbol: old.currencySymbol,
                requests: old.requests,
                totalTokens: old.totalTokens,
                dateString: old.dateString
            )
            let newStatus: QuotaStatus = updatedInfo.usedPercent >= 90 ? .overdraft : (updatedInfo.usedPercent >= 70 ? .low : .active)
            windowResults[.companyModel] = QuotaWindowResult(
                source: existing.source,
                displayName: existing.displayName,
                windows: [],
                planType: existing.planType,
                limitReached: updatedInfo.usedPercent >= 100,
                status: newStatus,
                fetchedAt: existing.fetchedAt,
                expired: existing.expired,
                errorMessage: existing.errorMessage,
                extraQuotaText: existing.extraQuotaText,
                balance: nil,
                dailySpend: updatedInfo
            )
            recomputeAggregate()
        }
        companyModelStatusMessage = "每日上限已更新为 ¥\(safe.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f", safe) : String(format: "%.1f", safe))"
    }

    func clearCompanyModelConfig() {
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                CompanyModelKeychainStore.delete()
            }.value
            self.companyModelConfigured = false
            self.companyModelEndpoint = nil
            self.replaceProvider(CompanyModelQuotaProvider(lowThresholdPercent: self.lowThresholdPercent))
            self.windowResults[.companyModel] = QuotaWindowResult(
                source: .companyModel,
                displayName: "DeepBank",
                windows: [],
                planType: nil,
                limitReached: nil,
                status: .unknown,
                fetchedAt: Date(),
                expired: false,
                errorMessage: "未配置 cURL（请在设置中粘贴）"
            )
            self.recomputeAggregate()
            self.companyModelStatusMessage = "已从钥匙串清除 DeepBank 接口配置"
        }
    }

    // MARK: - 刷新

    /// 仅在距上次刷新已满 5 分钟时才刷新（展开面板触发，5 分钟内重复展开防抖不发请求、不闪 loading）
    func refreshIfStale() async {
        if let last = lastBatchRefresh, last.duration(to: .now) < .seconds(300) {
            return
        }
        await refreshQuota(forceRefresh: false)
    }

    /// 并发刷新所有已启用 provider 窗口用量（带防重入保护）
    func refreshQuota(forceRefresh: Bool = false) async {
        guard !isFetching else { return }
        isFetching = true
        defer { isFetching = false }

        await withTaskGroup(of: Void.self) { group in
            for source in activeSources {
                group.addTask { @MainActor in
                    await self.refreshSingle(source, forceRefresh: forceRefresh)
                }
            }
        }
        lastBatchRefresh = .now
    }

    /// 单源刷新（例如刚登录完 Muse 或刚开启某个源）
    func refreshSingle(_ source: UsageSource, forceRefresh: Bool, resetMuseCache: Bool = false) async {
        guard let provider = providers[source] else { return }
        let previous = pendingRefreshes[source]
        if let previous, !resetMuseCache, (!forceRefresh || previous.forced) {
            await previous.task.value
            return
        }
        // 新强刷覆盖进行中的非强刷：先取消旧请求让 URLSession 立即中止，避免串联等待双倍超时
        previous?.task.cancel()

        let id = UUID()
        let task = Task { @MainActor in
            // 同一个 provider 串行取数，避免旧请求恢复已失效的缓存。
            await previous?.task.value
            guard !Task.isCancelled, self.pendingRefreshes[source]?.id == id else { return }
            if source == .muse {
                await self.refreshMuseConnectionStatus()
                guard !Task.isCancelled, self.pendingRefreshes[source]?.id == id else { return }
                if resetMuseCache {
                    (provider as? MuseQuotaProvider)?.invalidateCache()
                }
            }
            let result = await provider.fetch(forceRefresh: forceRefresh)
            guard !Task.isCancelled, self.pendingRefreshes[source]?.id == id else { return }
            self.pendingRefreshes.removeValue(forKey: source)
            self.windowResults[source] = result ?? QuotaWindowResult(
                source: source,
                displayName: provider.displayName,
                windows: [],
                planType: nil,
                limitReached: nil,
                status: .unknown,
                fetchedAt: Date(),
                expired: false,
                errorMessage: "取数失败"
            )
            self.recomputeAggregate()
            self.lastRefreshDate = Date()
        }
        pendingRefreshes[source] = PendingRefresh(id: id, forced: forceRefresh, task: task)
        await task.value
    }

    private func replaceProvider(_ provider: QuotaWindowProvider) {
        let source = provider.source
        pendingRefreshes.removeValue(forKey: source)?.task.cancel()
        providers[source] = provider
        windowResults.removeValue(forKey: source)
        recomputeAggregate()
    }

    private func recomputeAggregate() {
        let activeResults = activeSources.compactMap { windowResults[$0] }
        aggregateStatus = Self.aggregateWindowStatus(results: activeResults)
    }

    // MARK: - 聚合算法（v0.8 §2.2）

    /// 多 CLI 聚合：有数据的取最严重，全无数据 unknown。
    /// 优先级：overdraft > low > unknown > active
    static func aggregateWindowStatus(results: [QuotaWindowResult]) -> QuotaStatus {
        if results.isEmpty { return .unknown }

        // 全部 unknown（无数据）→ unknown
        let hasAnyData = results.contains { $0.hasDisplayData || $0.status != .unknown }
        if !hasAnyData { return .unknown }

        if results.contains(where: { $0.status == .overdraft }) { return .overdraft }
        if results.contains(where: { $0.status == .low }) { return .low }
        if results.contains(where: { $0.status == .unknown }) { return .unknown }
        return .active
    }

    // MARK: - 查询

    func windowResult(for source: UsageSource) -> QuotaWindowResult? {
        windowResults[source]
    }

    /// 更新阈值（设置页调用）
    func updateLowThreshold(_ percent: Double) {
        lowThresholdPercent = percent
        if let codex = providers[.codex] as? CodexQuotaProvider {
            codex.lowThresholdPercent = percent
        }
        saveConfig()
    }

    // MARK: - 聚合自检（v0.8 §2.3）

    static func aggregateSelfTestResult() -> String {
        func mkResult(_ status: QuotaStatus, _ hasWindows: Bool = true) -> QuotaWindowResult {
            QuotaWindowResult(
                source: .codex, displayName: "test",
                windows: hasWindows ? [UsageWindow(limitWindowSeconds: 18000, usedPercent: 50, resetAt: nil, resetAfterSeconds: nil)] : [],
                planType: nil, limitReached: nil,
                status: status, fetchedAt: Date(), expired: false, errorMessage: nil
            )
        }

        let cases: [(String, [QuotaWindowResult], QuotaStatus)] = [
            ("T1", [mkResult(.overdraft), mkResult(.low), mkResult(.active)], .overdraft),
            ("T2", [mkResult(.low), mkResult(.active)], .low),
            ("T3", [mkResult(.active), mkResult(.unknown, false)], .unknown),
            ("T4", [mkResult(.active), mkResult(.active)], .active),
            ("T5", [mkResult(.unknown, false), mkResult(.unknown, false)], .unknown),
            ("T6", [], .unknown),
            ("T7", [mkResult(.overdraft), mkResult(.unknown, false)], .overdraft),
            ("T8", [mkResult(.active), mkResult(.low), mkResult(.overdraft), mkResult(.unknown, false)], .overdraft),
        ]
        var results: [String] = []
        var allPass = true
        for (name, input, expected) in cases {
            let actual = aggregateWindowStatus(results: input)
            let pass = actual == expected
            if !pass { allPass = false }
            let mark = pass ? "✓" : "✗"
            let detail = pass ? "" : " \(actual.rawValue)≠\(expected.rawValue)"
            results.append("\(name): \(mark)\(detail)")
        }
        results.append(allPass ? "全部通过" : "有失败")
        return results.joined(separator: "\n")
    }
}
