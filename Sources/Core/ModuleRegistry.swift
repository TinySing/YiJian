// ModuleRegistry.swift — 模块注册表（模块清单）
// 持有已注册模块数组；四态视图按声明从注册表取入口。
// 新增模块：在 MacToolApp.swift 的 modules 数组加一行，老模块零改动。

import Foundation

@MainActor
final class ModuleRegistry: ObservableObject {
    @Published private(set) var modules: [MacToolModule] = []

    init(modules: [MacToolModule]) {
        self.modules = modules
    }

    /// 按 id 取模块
    func module(_ id: String) -> MacToolModule? {
        modules.first { $0.id == id }
    }

    /// 所有声明了面板卡片的模块
    var panelCardModules: [MacToolModule] {
        modules.filter { $0.declarations.panelCard }
    }

    /// 所有声明了菜单项的模块
    var menuItemModules: [MacToolModule] {
        modules.filter { $0.declarations.menuItem }
    }

    /// 所有声明了设置页的模块
    var settingsPageModules: [MacToolModule] {
        modules.filter { $0.declarations.settingsPage }
    }
}
