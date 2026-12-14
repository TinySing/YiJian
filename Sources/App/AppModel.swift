// AppModel.swift — 应用全局状态（唯一真实源）
// 所有窗口形态（菜单栏 Popover、悬浮窗、设置窗口）绑定同一个 AppModel。
// 数据持久化在 ~/Library/Application Support/YiJian/*.json。

import Foundation
import SwiftUI
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {

    // MARK: - 持久化状态

    @Published var config: AppConfig {
        didSet {
            guard config != oldValue else { return }
            pendingConfigSave?.cancel()
            pendingConfigSave = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                self?.saveConfig()
            }
        }
    }
    private let configFile = JSONFile<AppConfig>("config.json")
    private var lastSavedConfig: AppConfig
    private var pendingConfigSave: Task<Void, Never>?
    @Published private(set) var launchAtLoginNeedsApproval = false
    @Published private(set) var launchAtLoginError: String?

    // MARK: - 模块注册 + 模块 store

    let registry: ModuleRegistry
    let todoStore: TodoStore
    var quotaStore: QuotaStore?
    var schedulerStore: SchedulerStore?
    var windowManager: WindowManager?

    // MARK: - 便捷属性

    /// 数据目录路径（给设置页显示）
    var dataDirectoryPath: String { DataPaths.data.path }

    // MARK: - 初始化

    init(modules: [MacToolModule], todoStore: TodoStore) {
        let loadedConfig = configFile.load(default: .default) { $0.schemaVersion == 1 }
        self.config = loadedConfig
        self.lastSavedConfig = loadedConfig
        self.registry = ModuleRegistry(modules: modules)
        self.todoStore = todoStore
        refreshLaunchAtLoginStatus()
    }

    // MARK: - 登录时自动启动

    func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginNeedsApproval = status == .requiresApproval
        config.launchAtLogin = status == .enabled
        launchAtLoginError = nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                if SMAppService.mainApp.status == .requiresApproval {
                    openLoginItemsSettings()
                } else {
                    try SMAppService.mainApp.register()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginError = "无法\(enabled ? "开启" : "关闭")自启：\(error.localizedDescription)"
            return
        }
        refreshLaunchAtLoginStatus()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func attachQuotaStore(_ store: QuotaStore) {
        self.quotaStore = store
    }

    func attachSchedulerStore(_ store: SchedulerStore) {
        self.schedulerStore = store
    }

    func attachWindowManager(_ wm: WindowManager) {
        self.windowManager = wm
    }

    // MARK: - 持久化

    func saveConfig() {
        pendingConfigSave?.cancel()
        pendingConfigSave = nil
        if config != lastSavedConfig, configFile.save(config) {
            lastSavedConfig = config
        }
    }
}
