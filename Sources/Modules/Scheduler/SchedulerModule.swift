// SchedulerModule.swift — 定时任务模块注册

import SwiftUI

@MainActor
final class SchedulerModule: MacToolModule {
    let id = "scheduler"
    let displayName = "定时任务"
    let declarations = ModuleDeclarations(
        panelSummary: false,  // 悬浮窗状态行不显示定时摘要（放 Popover + 设置）
        panelCard: true,      // 展开面板中的最近执行结果
        menuItem: true,       // 菜单栏 Popover
        settingsPage: true    // 设置窗口
    )

    private let store: SchedulerStore

    init(store: SchedulerStore) {
        self.store = store
    }

    @MainActor func panelCardView() -> AnyView {
        AnyView(SchedulerPanelCard(store: store))
    }

    @MainActor func menuItems() -> [ModuleMenuItem] {
        []
    }

    @MainActor func settingsView() -> AnyView {
        AnyView(SchedulerSettingsView(store: store))
    }
}
