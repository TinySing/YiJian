// ModuleProtocol.swift — 模块统一接口
// 每个功能模块实现此协议；新增模块只需实现接口 + 在 App 注册数组加一行。
// 模块自带数据存储，不读写其他模块的数据文件。

import SwiftUI

/// 模块在四态中的声明：精简指标、面板卡片、菜单项、设置页。
/// 模块按需组合，不必全实现。
struct ModuleDeclarations {
    var panelSummary: Bool = false   // 吸附条/圆球上的精简指标
    var panelCard: Bool = false      // 展开面板中的卡片
    var menuItem: Bool = false       // 菜单栏下拉菜单项
    var settingsPage: Bool = false   // 设置窗口 sidebar 一项
}

/// 模块统一接口。编译期注册，非运行时插件。
protocol MacToolModule: AnyObject {
    /// 唯一标识，如 "quota"、"todo"、"scheduler"
    var id: String { get }
    /// 菜单/面板显示名
    var displayName: String { get }
    /// 该模块在四态中的声明
    var declarations: ModuleDeclarations { get }

    /// 该模块在展开面板中的卡片视图（未声明则返回空 AnyView）
    @MainActor func panelCardView() -> AnyView

    /// 该模块的菜单项（未声明则返回空数组）
    @MainActor func menuItems() -> [ModuleMenuItem]

    /// 该模块的设置页视图（未声明则返回空 AnyView）
    @MainActor func settingsView() -> AnyView
}

/// 菜单项：标题 + 动作闭包。
struct ModuleMenuItem {
    let title: String
    let action: () -> Void
    let isEnabled: Bool

    init(title: String, isEnabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.isEnabled = isEnabled
        self.action = action
    }
}
