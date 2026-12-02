// MacToolApp.swift — @main 入口
// 纯 AppKit 启动：NSApplication + AppDelegate。
// 不用 SwiftUI MenuBarExtra（B3 裁定改为 NSStatusItem + NSPopover）。
// LSUIElement=true（Info.plist）+ setActivationPolicy(.accessory)：不占 Dock。

import AppKit

@main
enum MacToolApp {
    static func main() {
        // 确保数据目录存在（~/Library/Application Support/YiJian）
        DataPaths.ensureDirectories()

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // 不占 Dock，菜单栏常驻
        app.run()
    }
}
