// TodoModule.swift — 待办模块注册

import SwiftUI

@MainActor
final class TodoModule: MacToolModule {
    let id = "todo"
    let displayName = "待办"
    let declarations = ModuleDeclarations(
        panelSummary: true,   // 吸附条/圆球上的精简指标
        panelCard: true,      // 展开面板中的卡片
        menuItem: true,       // 菜单栏 Popover 内
        settingsPage: true    // 设置窗口
    )

    private let store: TodoStore

    init(store: TodoStore) {
        self.store = store
    }

    @MainActor func panelCardView() -> AnyView {
        AnyView(TodoPanelCard(store: store))
    }

    @MainActor func menuItems() -> [ModuleMenuItem] {
        // Popover 方式下菜单项不再作为 NSMenuItem 使用；
        // 保留接口供未来纯菜单模式或快捷动作。
        []
    }

    @MainActor func settingsView() -> AnyView {
        AnyView(TodoSettingsView(store: store))
    }
}
